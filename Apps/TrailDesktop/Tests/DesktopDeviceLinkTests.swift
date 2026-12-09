import Foundation
import Testing
import TrailClient
import TrailInstallation
@testable import TrailDesktop

@Suite("Trail Desktop device links")
struct DesktopDeviceLinkTests {
    @Test("Canonical iOS and Android IDs round-trip through URLComponents")
    func roundTripsCanonicalIDs() throws {
        let identifiers = [
            "ios-simulator:807A9B12-CF88-43A9-919D-9BFA84E11C83",
            "android-emulator:Pixel_6_Pro",
            "android-emulator:QA%20Pixel%2FCanary",
            "ios-device:00008140-00102D441234001C",
            "android-device:ZY22B4C5Z6",
        ]

        for identifier in identifiers {
            let encoded = try DesktopDeviceLink(deviceID: identifier)
            let decoded = try DesktopDeviceLink(url: encoded.url)
            #expect(decoded == encoded)
            let components = try #require(
                URLComponents(url: encoded.url, resolvingAgainstBaseURL: false)
            )
            #expect(components.scheme == "trail")
            #expect(components.host == "device")
            #expect(components.queryItems == [URLQueryItem(name: "id", value: identifier)])
        }
    }

    @Test("Pairing links accept exactly one canonical attempt ID")
    func pairingLinkParses() throws {
        let id = "807a9b12-cf88-43a9-919d-9bfa84e11c83"
        let url = TrailDesktopLink.pairing(id: id)
        #expect(try DesktopLink(url: url) == .pairing(id: id))
    }

    @Test("Pairing links reject malformed IDs and extra parameters")
    func rejectsInvalidPairingLinks() throws {
        let id = "807a9b12-cf88-43a9-919d-9bfa84e11c83"
        for route in [
            "pairing?id=abc",
            "pairing?id=\(id.uppercased())",
            "pairing?id=\(id)&code=123456",
            "pairing?id=\(id)&id=\(id)",
            "pairing/path?id=\(id)",
        ] {
            let url = try #require(URL(string: "trail://\(route)"))
            #expect(throws: DesktopDeviceLinkError.invalidURL) { _ = try DesktopLink(url: url) }
        }
    }

    @Test("The CLI's update link parses, and only in its exact shape")
    func updateLinkParses() throws {
        // The link `trail update --confirm` opens: what the CLI builds is what the app accepts.
        let token = String(repeating: "a", count: TrailUpdateRequestToken.tokenLength)
        let url = TrailDesktopLink.updateInstall(token: token)
        #expect(try DesktopLink(url: url) == .update(token: token))
        #expect(DesktopLink.isUpdateRequest(url))
        for route in [
            "update",
            "update?install=1",
            "update?install=0&token=\(token)",
            "update?token=\(token)&install=1",
            "update?install=1&install=1",
            "update?install=1&id=x",
            "update?install=1&token=short",
            "update?install=1&token=\(token)&token=\(token)",
            "update?install=1&token=\(String(repeating: "+", count: TrailUpdateRequestToken.tokenLength))",
            "update/path?install=1&token=\(token)",
            "update?install=1&token=\(token)#now",
        ] {
            let bad = try #require(URL(string: "trail://\(route)"))
            #expect(throws: DesktopDeviceLinkError.invalidURL) { _ = try DesktopLink(url: bad) }
            #expect(!DesktopLink.isUpdateRequest(bad))
        }
    }

    @Test("Parser rejects an invalid route shape")
    func rejectsInvalidRoutes() throws {
        let urls = try [
            "https://device?id=ios-simulator:a",
            "trail://other?id=ios-simulator:a",
            "trail://device/path?id=ios-simulator:a",
            "trail://device?id=ios-simulator:a#fragment",
            "trail://device",
            "trail://device?id=ios-simulator:a&extra=value",
            "trail://device?id=ios-simulator:a&id=ios-simulator:b",
        ].map { try #require(URL(string: $0)) }

        for url in urls {
            #expect(throws: DesktopDeviceLinkError.self) {
                _ = try DesktopDeviceLink(url: url)
            }
        }
    }

    @Test("Parser rejects unknown, empty, malformed, and non-canonical device IDs")
    func rejectsInvalidIdentifiers() {
        let identifiers = [
            "",
            "ios-simulator:",
            "physical-device:abc",
            "android-emulator:Pixel 8",
            "android-emulator:Pixel%2fCanary",
            "android-emulator:Pixel%ZZCanary",
            "android-emulator:Pixel/Canary",
        ]

        for identifier in identifiers {
            #expect(throws: DesktopDeviceLinkError.self) {
                _ = try DesktopDeviceLink(deviceID: identifier)
            }
        }
    }

    @Test("Encoded query cannot smuggle a second parameter into the identifier")
    func queryInjectionIsData() throws {
        let url = try #require(URL(
            string: "trail://device?id=android-emulator%3APixel_8%26extra%3Dvalue"
        ))
        #expect(throws: DesktopDeviceLinkError.self) {
            _ = try DesktopDeviceLink(url: url)
        }
    }
}
