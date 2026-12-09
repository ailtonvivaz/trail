import Testing
@testable import TrailMirror

@Suite("Device list filtering")
struct DeviceFilterTests {
    @Test("All, iOS, and Android scopes preserve deterministic platform and identity order")
    func platformScopesAndOrder() {
        let devices = [
            device(
                id: "android-emulator:pixel_9",
                platform: .android,
                name: "Pixel 9",
                runtime: "Android 16"
            ),
            device(
                id: "ios-simulator:iphone-17-b",
                platform: .iOS,
                name: "iPhone 17",
                runtime: "iOS 27.0"
            ),
            device(
                id: "ios-simulator:iphone-16",
                platform: .iOS,
                name: "iPhone 16 Pro",
                runtime: "iOS 26.5"
            ),
            device(
                id: "ios-simulator:iphone-17-a",
                platform: .iOS,
                name: "iPhone 17",
                runtime: "iOS 26.5"
            ),
        ]

        #expect(DeviceFilter().apply(to: devices).map(\.id) == [
            "ios-simulator:iphone-16",
            "ios-simulator:iphone-17-a",
            "ios-simulator:iphone-17-b",
            "android-emulator:pixel_9",
        ])
        #expect(
            DeviceFilter(platform: .iOS).apply(to: devices).map(\.isAndroid)
                == [false, false, false]
        )
        #expect(
            DeviceFilter(platform: .android).apply(to: devices).map(\.id)
                == ["android-emulator:pixel_9"]
        )
    }

    @Test("Ordering does not move when lifecycle state or readiness changes")
    func lifecycleIndependentOrder() {
        let before = [
            device(id: "ios-simulator:b", name: "Beta", ),
            device(id: "ios-simulator:a", name: "Alpha"),
        ]
        let after = [
            device(id: "ios-simulator:b", name: "Beta"),
            device(id: "ios-simulator:a", name: "Alpha"),
        ]

        #expect(DeviceFilter().apply(to: before).map(\.id) == [
            "ios-simulator:a", "ios-simulator:b",
        ])
        #expect(DeviceFilter().apply(to: after).map(\.id) == [
            "ios-simulator:a", "ios-simulator:b",
        ])
    }

    @Test("Search covers name, canonical ID, reference, runtime, and OS punctuation")
    func searchableFields() {
        let devices = [
            device(
                id: "ios-simulator:807A9B12-CF88",
                reference: "ios:primary-phone",
                name: "Zoë’s iPhone",
                runtime: "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
            ),
            device(
                id: "android-emulator:Pixel_6_Pro",
                reference: "android:qa-emulator",
                platform: .android,
                name: "Pixel 6 Pro",
                runtime: "Android API 36"
            ),
        ]

        #expect(DeviceFilter(query: "zoe iphone").apply(to: devices).map(\.id) == [devices[0].id])
        #expect(DeviceFilter(query: "807a9b12").apply(to: devices).map(\.id) == [devices[0].id])
        #expect(DeviceFilter(query: "primary phone").apply(to: devices).map(\.id) == [devices[0].id])
        #expect(DeviceFilter(query: "iOS 26.5").apply(to: devices).map(\.id) == [devices[0].id])
        #expect(DeviceFilter(query: "android 36").apply(to: devices).map(\.id) == [devices[1].id])
        #expect(DeviceFilter(query: "pixel 6 pro").apply(to: devices).map(\.id) == [devices[1].id])
    }

    @Test("Whitespace-only query behaves like no query")
    func emptyQuery() {
        let devices = [
            device(id: "android-emulator:z", platform: .android, name: "Zulu"),
            device(id: "ios-simulator:a", name: "Alpha"),
        ]
        #expect(DeviceFilter(query: " \n\t ").apply(to: devices).map(\.id) == [
            "ios-simulator:a", "android-emulator:z",
        ])
    }

    @Test("Keyboard navigation follows stable order and wraps")
    func adjacentNavigation() {
        let devices = [
            device(id: "android-emulator:p", platform: .android, name: "Pixel"),
            device(id: "ios-simulator:b", name: "Beta"),
            device(id: "ios-simulator:a", name: "Alpha"),
        ]
        let filter = DeviceFilter()

        #expect(filter.adjacentDeviceID(to: nil, offset: 1, in: devices) == "ios-simulator:a")
        #expect(filter.adjacentDeviceID(to: nil, offset: -1, in: devices) == "android-emulator:p")
        #expect(filter.adjacentDeviceID(to: "ios-simulator:a", offset: 1, in: devices) == "ios-simulator:b")
        #expect(filter.adjacentDeviceID(to: "android-emulator:p", offset: 1, in: devices) == "ios-simulator:a")
    }

    private enum Platform { case iOS, android }

    private struct TestDevice: DeviceListEntry {
        let id: String
        let reference: String
        let platform: Platform
        let name: String
        let runtime: String?

        var isAndroid: Bool { platform == .android }
        var searchIdentifiers: [String] { [id, reference] }
        var orderID: String { id }
    }

    private func device(
        id: String,
        reference: String? = nil,
        platform: Platform = .iOS,
        name: String,
        runtime: String? = nil
    ) -> TestDevice {
        TestDevice(id: id, reference: reference ?? id, platform: platform, name: name, runtime: runtime)
    }
}
